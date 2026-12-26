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

func TestCrossPlatformConfigBundleRoundTrip(t *testing.T) {
	ctx := context.Background()

	// 1. Seed source engine (e.g., macOS)
	srcStore, err := db.Open(filepath.Join(t.TempDir(), "src.db"))
	if err != nil {
		t.Fatalf("open src store: %v", err)
	}
	defer srcStore.Close()

	if err := srcStore.UpsertScope(ctx, db.LibraryScope{
		ScopeID:        "sc-mac-movies",
		SiteID:         "mac-site-1",
		RootPath:       "/Movies",
		Kind:           "movie",
		ScrapeProvider: "tmdb",
		WritebackNfo:   true,
		Label:          "Movies",
	}); err != nil {
		t.Fatalf("upsert scope: %v", err)
	}
	if err := srcStore.SetFavorite(ctx, db.FavoriteRow{
		SiteID:     "mac-site-1",
		RemotePath: "/Movies/Dune.mkv",
		Kind:       "video",
	}); err != nil {
		t.Fatalf("set favorite: %v", err)
	}
	if err := srcStore.UpsertSkipConfig(ctx, db.SkipConfigRow{
		ScopeKey: "/Anime/Frieren",
		IntroSec: 90,
		OutroSec: 85,
	}); err != nil {
		t.Fatalf("upsert skip: %v", err)
	}
	if err := srcStore.UpsertPlaylist(ctx, db.PlaylistRow{
		PlaylistID: "pl-chill",
		SiteID:     "mac-site-1",
		Name:       "Late Night",
		Kind:       "music",
		TracksJSON: `["/Music/a.flac"]`,
	}); err != nil {
		t.Fatalf("upsert playlist: %v", err)
	}
	if _, err := srcStore.BookLibrary(ctx, []byte(`{"sources":[{"name":"DemoSource","url":"https://example.com"}]}`)); err != nil {
		t.Fatalf("seed book library: %v", err)
	}

	srcSrv := New(srcStore, "tok-src")
	srcPort, err := srcSrv.Start(0)
	if err != nil {
		t.Fatalf("start src server: %v", err)
	}
	defer srcSrv.Close()

	reqExport, _ := http.NewRequest(http.MethodGet, fmt.Sprintf("http://127.0.0.1:%d/v1/config/export", srcPort), nil)
	reqExport.Header.Set("Authorization", "Bearer tok-src")
	respExport, err := http.DefaultClient.Do(reqExport)
	if err != nil {
		t.Fatalf("export request failed: %v", err)
	}
	defer respExport.Body.Close()
	if respExport.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on export, got %d", respExport.StatusCode)
	}
	var exported EngineConfigData
	if err := json.NewDecoder(respExport.Body).Decode(&exported); err != nil {
		t.Fatalf("decode exported bundle: %v", err)
	}
	if len(exported.Scopes) != 1 || len(exported.Favorites) != 1 || len(exported.SkipConfigs) != 1 || len(exported.Playlists) != 1 {
		t.Fatalf("unexpected exported counts: %+v", exported)
	}

	reqExport.URL.RawQuery = "format=bundle"
	bundleResponse, err := http.DefaultClient.Do(reqExport)
	if err != nil {
		t.Fatal(err)
	}
	defer bundleResponse.Body.Close()
	var bundle configImportRequest
	if err := json.NewDecoder(bundleResponse.Body).Decode(&bundle); err != nil {
		t.Fatal(err)
	}
	if bundle.EngineData == nil || len(bundle.Scopes) != 1 || len(bundle.EngineData.Scopes) != 1 ||
		bundle.Scopes[0].ScopeID != bundle.EngineData.Scopes[0].ScopeID {
		t.Fatal("compatibility fields and engine snapshot diverged")
	}

	// 2. Import into a fresh target engine (e.g., Windows / Android / iOS) mapped to a new site ID
	dstStore, err := db.Open(filepath.Join(t.TempDir(), "dst.db"))
	if err != nil {
		t.Fatalf("open dst store: %v", err)
	}
	defer dstStore.Close()

	dstSrv := New(dstStore, "tok-dst")
	dstPort, err := dstSrv.Start(0)
	if err != nil {
		t.Fatalf("start dst server: %v", err)
	}
	defer dstSrv.Close()

	importBody, _ := json.Marshal(map[string]any{
		"target_site_id": "android-local-site",
		"engine_data":    exported,
	})
	reqImport, _ := http.NewRequest(http.MethodPost, fmt.Sprintf("http://127.0.0.1:%d/v1/config/import", dstPort), bytes.NewReader(importBody))
	reqImport.Header.Set("Authorization", "Bearer tok-dst")
	reqImport.Header.Set("Content-Type", "application/json")
	respImport, err := http.DefaultClient.Do(reqImport)
	if err != nil {
		t.Fatalf("import request failed: %v", err)
	}
	defer respImport.Body.Close()
	if respImport.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on import, got %d", respImport.StatusCode)
	}

	var result struct {
		OK                  bool `json:"ok"`
		ImportedScopes      int  `json:"imported_scopes"`
		ImportedFavorites   int  `json:"imported_favorites"`
		ImportedSkipConfigs int  `json:"imported_skip_configs"`
		ImportedPlaylists   int  `json:"imported_playlists"`
		ImportedBookLibrary bool `json:"imported_book_library"`
	}
	if err := json.NewDecoder(respImport.Body).Decode(&result); err != nil {
		t.Fatalf("decode import result: %v", err)
	}
	if !result.OK || result.ImportedScopes != 1 || result.ImportedFavorites != 1 || result.ImportedSkipConfigs != 1 || result.ImportedPlaylists != 1 || !result.ImportedBookLibrary {
		t.Fatalf("unexpected import result: %+v", result)
	}

	// Verify data landed under target_site_id
	dstScopes, err := dstStore.ListScopes(ctx, "android-local-site", "")
	if err != nil || len(dstScopes) != 1 || dstScopes[0].RootPath != "/Movies" {
		t.Fatalf("expected mapped scope /Movies, got %+v (err=%v)", dstScopes, err)
	}
	dstFavs, err := dstStore.ListFavorites(ctx, "android-local-site", "")
	if err != nil || len(dstFavs) != 1 || dstFavs[0].RemotePath != "/Movies/Dune.mkv" {
		t.Fatalf("expected mapped favorite /Movies/Dune.mkv, got %+v (err=%v)", dstFavs, err)
	}
	dstSkip, err := dstStore.GetSkipConfig(ctx, "/Anime/Frieren")
	if err != nil || dstSkip == nil || dstSkip.IntroSec != 90 || dstSkip.OutroSec != 85 {
		t.Fatalf("expected skip config 90/85, got %+v (err=%v)", dstSkip, err)
	}
	dstLib, err := dstStore.BookLibrary(ctx, nil)
	if err != nil || !bytes.Contains(dstLib, []byte("DemoSource")) {
		t.Fatalf("expected book library DemoSource, got %s (err=%v)", string(dstLib), err)
	}
}

func TestLibraryScopesPreferEngineSnapshotAndSupportLegacyAlbums(t *testing.T) {
	for _, tc := range []struct {
		body string
		want string
	}{
		{`{"scopes":[{"root_path":"/old"}],"engine_data":{"scopes":[{"root_path":"/new"}]}}`, "/new"},
		{`{"scopes":[{"root_path":"/old"}],"photos":{"album_root":"/old"},"engine_data":{"scopes":[]}}`, ""},
		{`{"scopes":[{"root_path":"/legacy"}]}`, "/legacy"},
		{`{"photos":{"sources":[{"remote_path":"/camera"}]}}`, "/camera"},
	} {
		var req configImportRequest
		if err := json.Unmarshal([]byte(tc.body), &req); err != nil {
			t.Fatal(err)
		}
		got := req.libraryScopes()
		if tc.want == "" && len(got) == 0 {
			continue
		}
		if len(got) != 1 || got[0].RootPath != tc.want {
			t.Fatalf("expected %q, got %+v", tc.want, got)
		}
	}
}
