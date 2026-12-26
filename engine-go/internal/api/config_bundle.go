package api

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"strings"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
)

// EngineConfigData holds unified engine-go state that can be exported on any
// platform (macOS / Windows / Android / iOS) and imported cleanly on any other.
type EngineConfigData struct {
	SchemaVersion  int                   `json:"schema_version"`
	ExportedAt     string                `json:"exported_at"`
	Scopes         []db.LibraryScope     `json:"scopes"`
	Favorites      []db.FavoriteRow      `json:"favorites"`
	SkipConfigs    []db.SkipConfigRow    `json:"skip_configs"`
	Playlists      []db.PlaylistRow      `json:"playlists"`
	BookLibrary    json.RawMessage       `json:"book_library,omitempty"`
	CinemaSettings *db.CinemaSettingsRow `json:"cinema_settings,omitempty"`
	NasDevices     []db.NasDeviceRow     `json:"nas_devices,omitempty"`
	AppPrefs       map[string]string     `json:"app_prefs,omitempty"`
}

type legacyPhotos struct {
	AlbumRoot string `json:"album_root"`
	Sources   []struct {
		RemotePath string `json:"remote_path"`
	} `json:"sources"`
}

type configImportRequest struct {
	Photos         legacyPhotos          `json:"photos,omitempty"`
	Scraper        *db.CinemaSettingsRow `json:"scraper,omitempty"`
	TargetSiteID   string                `json:"target_site_id"`
	EngineData     *EngineConfigData     `json:"engine_data,omitempty"`
	Scopes         []db.LibraryScope     `json:"scopes,omitempty"`
	Favorites      []db.FavoriteRow      `json:"favorites,omitempty"`
	SkipConfigs    []db.SkipConfigRow    `json:"skip_configs,omitempty"`
	Playlists      []db.PlaylistRow      `json:"playlists,omitempty"`
	BookLibrary    json.RawMessage       `json:"book_library,omitempty"`
	CinemaSettings *db.CinemaSettingsRow `json:"cinema_settings,omitempty"`
	NasDevices     []db.NasDeviceRow     `json:"nas_devices,omitempty"`
	AppPrefs       map[string]string     `json:"app_prefs,omitempty"`
}

// Older clients emitted two copies of the library. A present engine list,
// including [], is authoritative. Only fall back for pre-engine exports.
func (req configImportRequest) libraryScopes() []db.LibraryScope {
	if req.EngineData != nil && req.EngineData.Scopes != nil {
		return req.EngineData.Scopes
	}
	scopes := append([]db.LibraryScope{}, req.Scopes...)
	addPhoto := func(path string) {
		if path = strings.TrimSpace(path); path != "" && path != "/" {
			scopes = append(scopes, db.LibraryScope{RootPath: path, Kind: "photos"})
		}
	}
	addPhoto(req.Photos.AlbumRoot)
	for _, src := range req.Photos.Sources {
		addPhoto(src.RemotePath)
	}
	return scopes
}

func deterministicScopeID(siteID, kind, rootPath string) string {
	sum := sha256.Sum256([]byte(strings.TrimSpace(siteID) + "|" + strings.TrimSpace(kind) + "|" + db.NormalizePath(rootPath)))
	return "sc-" + hex.EncodeToString(sum[:8])
}

func (s *Server) registerConfigBundle() {
	s.mux.HandleFunc("/v1/config/export", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		ctx := r.Context()
		siteID := strings.TrimSpace(r.URL.Query().Get("site_id"))

		scopes, err := s.Store.ListScopes(ctx, siteID, "")
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if scopes == nil {
			scopes = []db.LibraryScope{}
		}

		favorites, err := s.Store.ListFavorites(ctx, siteID, "")
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if favorites == nil {
			favorites = []db.FavoriteRow{}
		}

		skips, err := s.Store.ListSkipConfigs(ctx)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if skips == nil {
			skips = []db.SkipConfigRow{}
		}

		playlists, err := s.Store.ListPlaylists(ctx, siteID, "")
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if playlists == nil {
			playlists = []db.PlaylistRow{}
		}

		var bookLib json.RawMessage
		if raw, err := s.Store.BookLibrary(ctx, nil); err == nil && len(raw) > 0 && json.Valid(raw) {
			bookLib = json.RawMessage(raw)
		}

		var cinemaCfgPtr *db.CinemaSettingsRow
		if cs, err := s.Store.GetCinemaSettings(ctx); err == nil {
			cinemaCfgPtr = &cs
		}
		nasDevices, _ := s.Store.ListNasDevices(ctx)
		appPrefs, _ := s.Store.GetAppPrefs(ctx)

		out := EngineConfigData{
			SchemaVersion:  2,
			ExportedAt:     time.Now().UTC().Format(time.RFC3339),
			Scopes:         scopes,
			Favorites:      favorites,
			SkipConfigs:    skips,
			Playlists:      playlists,
			BookLibrary:    bookLib,
			CinemaSettings: cinemaCfgPtr,
			NasDevices:     nasDevices,
			AppPrefs:       appPrefs,
		}
		if r.URL.Query().Get("format") == "bundle" {
			// Compatibility fields are derived from exactly the same snapshot.
			sources := []map[string]string{}
			album := ""
			for _, sc := range scopes {
				if sc.Kind == "photos" {
					if album == "" {
						album = sc.RootPath
					}
					sources = append(sources, map[string]string{"remote_path": sc.RootPath, "title": sc.Label})
				}
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"schema_version": 1,
				"format":         "openlistdrive_glass_config",
				"exported_at":    out.ExportedAt,
				"engine_data":    out,
				"scopes":         scopes,
				"scraper":        cinemaCfgPtr,
				"photos":         map[string]any{"album_root": album, "sources": sources},
			})
			return
		}
		_ = json.NewEncoder(w).Encode(out)
	})

	s.mux.HandleFunc("/v1/config/import", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req configImportRequest
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16<<20)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		ctx := r.Context()
		targetSiteID := strings.TrimSpace(req.TargetSiteID)

		scopes := req.libraryScopes()
		favorites := append([]db.FavoriteRow{}, req.Favorites...)
		skips := append([]db.SkipConfigRow{}, req.SkipConfigs...)
		playlists := append([]db.PlaylistRow{}, req.Playlists...)
		bookLib := req.BookLibrary

		cinemaCfg := req.CinemaSettings
		nasDevices := append([]db.NasDeviceRow{}, req.NasDevices...)
		appPrefs := map[string]string{}
		for k, v := range req.AppPrefs {
			appPrefs[k] = v
		}
		if req.EngineData != nil {
			favorites = append(favorites, req.EngineData.Favorites...)
			skips = append(skips, req.EngineData.SkipConfigs...)
			playlists = append(playlists, req.EngineData.Playlists...)
			nasDevices = append(nasDevices, req.EngineData.NasDevices...)
			for k, v := range req.EngineData.AppPrefs {
				if _, exists := appPrefs[k]; !exists {
					appPrefs[k] = v
				}
			}
			if len(bookLib) == 0 && len(req.EngineData.BookLibrary) > 0 {
				bookLib = req.EngineData.BookLibrary
			}
			if cinemaCfg == nil && req.EngineData.CinemaSettings != nil {
				cinemaCfg = req.EngineData.CinemaSettings
			}
		}
		if cinemaCfg == nil {
			cinemaCfg = req.Scraper
		}
		fail := func() {
			http.Error(w, "configuration import incomplete", http.StatusInternalServerError)
		}
		if cinemaCfg != nil && (strings.TrimSpace(cinemaCfg.TmdbAPIKey) != "" || strings.TrimSpace(cinemaCfg.TmdbAPIBase) != "") {
			if err := s.Store.SaveCinemaSettings(ctx, *cinemaCfg); err != nil {
				fail()
				return
			}
		}
		importedNas := 0
		for _, nd := range nasDevices {
			if strings.TrimSpace(nd.DeviceID) == "" && strings.TrimSpace(nd.Name) == "" {
				continue
			}
			if err := s.Store.UpsertNasDevice(ctx, nd); err != nil {
				fail()
				return
			}
			importedNas++
		}
		if len(appPrefs) > 0 {
			if err := s.Store.SetAppPrefsBulk(ctx, appPrefs); err != nil {
				fail()
				return
			}
		}

		importedScopes := 0
		seenScopes := map[string]bool{}
		for _, sc := range scopes {
			if strings.TrimSpace(sc.RootPath) == "" {
				continue
			}
			rp := db.NormalizePath(sc.RootPath)
			kind := strings.TrimSpace(sc.Kind)
			if rp == "" || kind == "" {
				continue
			}
			sid := targetSiteID
			if sid == "" {
				sid = strings.TrimSpace(sc.SiteID)
			}
			if sid == "" {
				sid = "local-openlist"
			}
			dedupeKey := sid + "|" + kind + "|" + rp
			if seenScopes[dedupeKey] {
				continue
			}
			seenScopes[dedupeKey] = true
			sc.SiteID = sid
			sc.RootPath = rp
			sc.Kind = kind
			if strings.TrimSpace(sc.ScopeID) == "" || targetSiteID != "" {
				sc.ScopeID = deterministicScopeID(sid, kind, rp)
			}
			if strings.TrimSpace(sc.ScrapeProvider) == "" {
				if kind == "anime" {
					sc.ScrapeProvider = "bangumi"
				} else if kind == "movie" || kind == "tv" {
					sc.ScrapeProvider = "tmdb"
				} else {
					sc.ScrapeProvider = "local"
				}
			}
			if err := s.Store.UpsertScope(ctx, sc); err != nil {
				fail()
				return
			}
			importedScopes++
		}

		importedFavorites := 0
		for _, fav := range favorites {
			rp := db.NormalizePath(fav.RemotePath)
			if rp == "" || rp == "/" {
				continue
			}
			if targetSiteID != "" {
				fav.SiteID = targetSiteID
			} else if strings.TrimSpace(fav.SiteID) == "" {
				fav.SiteID = "local-openlist"
			}
			fav.RemotePath = rp
			if err := s.Store.SetFavorite(ctx, fav); err != nil {
				fail()
				return
			}
			importedFavorites++
		}

		importedSkips := 0
		for _, cfg := range skips {
			if strings.TrimSpace(cfg.ScopeKey) == "" {
				continue
			}
			if err := s.Store.UpsertSkipConfig(ctx, cfg); err != nil {
				fail()
				return
			}
			importedSkips++
		}

		importedPlaylists := 0
		for _, pl := range playlists {
			if strings.TrimSpace(pl.PlaylistID) == "" || strings.TrimSpace(pl.Name) == "" {
				continue
			}
			if targetSiteID != "" {
				pl.SiteID = targetSiteID
			} else if strings.TrimSpace(pl.SiteID) == "" {
				pl.SiteID = "local-openlist"
			}
			if err := s.Store.UpsertPlaylist(ctx, pl); err != nil {
				fail()
				return
			}
			importedPlaylists++
		}

		importedBookLib := false
		trimmedLib := strings.TrimSpace(string(bookLib))
		if len(trimmedLib) > 2 && trimmedLib != "{}" && strings.HasPrefix(trimmedLib, "{") && json.Valid([]byte(trimmedLib)) {
			if _, err := s.Store.BookLibrary(ctx, []byte(trimmedLib)); err != nil {
				fail()
				return
			}
			importedBookLib = true
		}

		_ = json.NewEncoder(w).Encode(map[string]any{
			"ok":                    true,
			"imported_scopes":       importedScopes,
			"imported_favorites":    importedFavorites,
			"imported_skip_configs": importedSkips,
			"imported_playlists":    importedPlaylists,
			"imported_book_library": importedBookLib,
			"imported_nas_devices":  importedNas,
			"imported_app_prefs":    len(appPrefs),
		})
	})
}
