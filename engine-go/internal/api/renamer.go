package api

import (
	"encoding/json"
	"net/http"
	"path"
	"strings"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/renamer"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/scraper"
)

func (s *Server) registerRenamer() {
	s.mux.HandleFunc("/v1/cinema/rename/preview", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID        string `json:"site_id"`
			OpenListURL   string `json:"openlist_url"`
			OpenListToken string `json:"openlist_token"`
			DirPath       string `json:"dir_path"`
			Kind          string `json:"kind"` // movie | tv | anime
			ResolveOnline bool   `json:"resolve_online"`
			TmdbAPIKey    string `json:"tmdb_api_key"`
			TmdbAPIBase   string `json:"tmdb_api_base"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 256*1024)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if req.Kind == "video_personal" {
			_ = json.NewEncoder(w).Encode(map[string]any{"items": []renamer.RenamePlanItem{}, "skipped_reason": "self_shot_protected"})
			return
		}
		olURL, olTok := s.resolveOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)
		cfg := s.effectiveScraperConfig(r.Context(), req.TmdbAPIKey, req.TmdbAPIBase, "", "")
		sc := scraper.New(cfg)
		ol := renamer.NewOpenListClient(olURL, olTok)
		ol.HTTP = photosDirectHTTP
		items, err := renamer.PlanDirectoryRenames(r.Context(), ol, sc, req.DirPath, req.Kind, req.ResolveOnline)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		if items == nil {
			items = []renamer.RenamePlanItem{}
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"count": len(items),
			"items": items,
		})
	})

	// Execute standardized rename FIRST, then scrape & optionally writeback .nfo for every renamed video!
	s.mux.HandleFunc("/v1/cinema/rename/apply", func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		var req struct {
			SiteID        string                   `json:"site_id"`
			OpenListURL   string                   `json:"openlist_url"`
			OpenListToken string                   `json:"openlist_token"`
			Items         []renamer.RenamePlanItem `json:"items"`
			ScrapeAfter   bool                     `json:"scrape_after"`
			WritebackNfo  bool                     `json:"writeback_nfo"`
			TmdbAPIKey    string                   `json:"tmdb_api_key"`
			TmdbAPIBase   string                   `json:"tmdb_api_base"`
		}
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20)).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		olURL, olTok := s.resolveOpenListSession(req.SiteID, req.OpenListURL, req.OpenListToken)
		ol := renamer.NewOpenListClient(olURL, olTok)
		ol.HTTP = photosDirectHTTP
		res := renamer.ApplyPlan(r.Context(), ol, req.Items)

		// Immediately migrate renamed file & directory paths in SQLite so zero ghost old paths remain & watch progress is preserved!
		affectedDirSet := map[string]bool{}
		if req.SiteID != "" && res.Renamed > 0 {
			for _, it := range res.AppliedFiles {
				if !it.IsDir && it.OldPath != "" && it.NewPath != "" && it.OldPath != it.NewPath {
					_ = s.Store.MigrateRenamedPath(r.Context(), req.SiteID, it.OldPath, it.NewPath, it.NewName)
					affectedDirSet[db.NormalizePath(it.DirPath)] = true
				}
			}
			for _, dirPair := range res.RenamedDirs {
				oldD := db.NormalizePath(dirPair[0])
				newD := db.NormalizePath(dirPair[1])
				_ = s.Store.MigrateRenamedDirPrefix(r.Context(), req.SiteID, oldD, newD)
				affectedDirSet[db.NormalizePath(path.Dir(oldD))] = true
				affectedDirSet[newD] = true
			}
		}
		affectedDirs := make([]string, 0, len(affectedDirSet))
		for d := range affectedDirSet {
			affectedDirs = append(affectedDirs, d)
		}

		scraped := 0
		if req.ScrapeAfter && res.Renamed > 0 {
			sc := scraper.New(s.effectiveScraperConfig(r.Context(), req.TmdbAPIKey, req.TmdbAPIBase, "", ""))
			for _, it := range res.AppliedFiles {
				if it.IsDir || it.IsSidecar || it.MediaType == "video_personal" {
					continue
				}
				enr := sc.ScrapeOne(r.Context(), req.SiteID, it.NewPath, it.NewName, it.MediaType, "")
				if enr != nil {
					if req.SiteID != "" {
						_ = s.localLibrary().UpsertEnrichment(r.Context(), *enr)
					}
					scraped++
					if req.WritebackNfo && enr.Title != "" {
						nfoName := strings.TrimSuffix(it.NewName, path.Ext(it.NewName)) + ".nfo"
						xmlDoc := scraper.BuildKodiNFO(*enr)
						_ = ol.WriteFile(r.Context(), path.Join(it.DirPath, nfoName), []byte(xmlDoc))
					}
				}
			}
		}

		_ = json.NewEncoder(w).Encode(map[string]any{
			"renamed":       res.Renamed,
			"failed":        res.Failed,
			"errors":        res.Errors,
			"scraped":       scraped,
			"affected_dirs": affectedDirs,
		})
	})
}
