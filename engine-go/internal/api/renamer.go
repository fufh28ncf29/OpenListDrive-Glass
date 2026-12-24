package api

import (
	"encoding/json"
	"fmt"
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
		sc := s.Scraper
		if req.TmdbAPIKey != "" || req.TmdbAPIBase != "" {
			cfg := sc.Cfg
			if req.TmdbAPIKey != "" {
				cfg.TmdbAPIKey = req.TmdbAPIKey
			}
			if req.TmdbAPIBase != "" {
				cfg.TmdbAPIBase = req.TmdbAPIBase
			}
			sc = scraper.New(cfg)
		}
		ol := renamer.NewOpenListClient(req.OpenListURL, req.OpenListToken)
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
		ol := renamer.NewOpenListClient(req.OpenListURL, req.OpenListToken)
		res := renamer.ApplyPlan(r.Context(), ol, req.Items)

		scraped := 0
		if req.ScrapeAfter && res.Renamed > 0 {
			sc := s.Scraper
			if req.TmdbAPIKey != "" || req.TmdbAPIBase != "" {
				cfg := sc.Cfg
				if req.TmdbAPIKey != "" {
					cfg.TmdbAPIKey = req.TmdbAPIKey
				}
				if req.TmdbAPIBase != "" {
					cfg.TmdbAPIBase = req.TmdbAPIBase
				}
				sc = scraper.New(cfg)
			}
			for _, it := range req.Items {
				if it.IsSidecar || it.MediaType == "video_personal" {
					continue
				}
				enr := sc.ScrapeOne(r.Context(), req.SiteID, it.NewPath, it.NewName, it.MediaType, "")
				if enr != nil {
					if req.SiteID != "" {
						_ = s.Store.UpsertEnrichment(r.Context(), *enr)
						_ = s.Store.UpsertIndexedFiles(r.Context(), []db.IndexedFile{{
							SiteID: req.SiteID, DirPath: it.DirPath, RemotePath: it.NewPath, Name: it.NewName,
						}})
					}
					scraped++
					if req.WritebackNfo && enr.Title != "" {
						nfoName := strings.TrimSuffix(it.NewName, path.Ext(it.NewName)) + ".nfo"
						tag := "movie"
						if it.MediaType != "movie" {
							tag = "episodedetails"
						}
						yr := ""
						if enr.Year != nil && *enr.Year > 0 {
							yr = fmt.Sprintf("  <year>%d</year>\n", *enr.Year)
						}
						xmlDoc := fmt.Sprintf("<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<%s>\n  <title>%s</title>\n%s  <plot>%s</plot>\n</%s>\n",
							tag, escapeXMLText(enr.Title), yr, escapeXMLText(enr.Overview), tag)
						_ = ol.WriteFile(r.Context(), path.Join(it.DirPath, nfoName), []byte(xmlDoc))
					}
				}
			}
		}

		_ = json.NewEncoder(w).Encode(map[string]any{
			"renamed": res.Renamed,
			"failed":  res.Failed,
			"errors":  res.Errors,
			"scraped": scraped,
		})
	})
}

func escapeXMLText(s string) string {
	return strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;", "\"", "&quot;").Replace(s)
}
