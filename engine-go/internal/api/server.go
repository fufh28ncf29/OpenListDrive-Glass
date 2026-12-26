package api

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/db"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/lyrics"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/scraper"
	"github.com/fufh28ncf29/OpenListDrive-Glass/engine-go/internal/syncmeta"
)

type cinemaOpenListSession struct {
	OpenListURL   string
	OpenListToken string
	UpdatedAt     time.Time
}

type Server struct {
	Store          *db.Store
	Lyrics         *lyrics.Aggregator
	Scraper        *scraper.Scraper
	SyncRunner     *syncmeta.CloudRunner
	Token          string
	settings       syncSettings
	mux            *http.ServeMux
	ln             net.Listener
	httpSrv        *http.Server
	logMu          sync.Mutex
	diagLogs       []string
	cinemaMu       sync.RWMutex
	cinemaSessions map[string]cinemaOpenListSession
	app            *appRuntimeState
	nas            *nasSessionManager
}

type statusCaptureWriter struct {
	http.ResponseWriter
	status int
}

func (w *statusCaptureWriter) WriteHeader(code int) {
	w.status = code
	w.ResponseWriter.WriteHeader(code)
}

func (s *Server) logDiag(level, tag, msg string) {
	line := time.Now().Format("2006-01-02 15:04:05.000") + " [" + level + "] [" + tag + "] " + msg
	s.logMu.Lock()
	s.diagLogs = append(s.diagLogs, line)
	if len(s.diagLogs) > 1000 {
		s.diagLogs = s.diagLogs[len(s.diagLogs)-1000:]
	}
	s.logMu.Unlock()
}

func (s *Server) recentDiagLogs(limit int) []string {
	if limit <= 0 {
		limit = 300
	}
	s.logMu.Lock()
	defer s.logMu.Unlock()
	if len(s.diagLogs) <= limit {
		out := make([]string, len(s.diagLogs))
		copy(out, s.diagLogs)
		return out
	}
	out := make([]string, limit)
	copy(out, s.diagLogs[len(s.diagLogs)-limit:])
	return out
}

func New(store *db.Store, token string) *Server {
	if token == "" {
		b := make([]byte, 16)
		_, _ = rand.Read(b)
		token = hex.EncodeToString(b)
	}
	s := &Server{
		Store:          store,
		Lyrics:         lyrics.NewAggregator(),
		Scraper:        scraper.New(scraper.Config{}),
		SyncRunner:     syncmeta.NewCloudRunner(),
		Token:          token,
		mux:            http.NewServeMux(),
		cinemaSessions: make(map[string]cinemaOpenListSession),
		app:            newAppRuntimeState(),
		nas:            newNasSessionManager(),
	}
	s.loadSyncSettings()
	s.registerRoutes()
	return s
}

func (s *Server) Start(port int) (int, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:"+strconv.Itoa(port))
	if err != nil {
		return 0, err
	}
	s.ln = ln
	s.httpSrv = &http.Server{Handler: s.authMiddleware(s.mux)}
	go func() { _ = s.httpSrv.Serve(ln) }()
	return ln.Addr().(*net.TCPAddr).Port, nil
}

func (s *Server) Close() error {
	s.settings.mu.Lock()
	s.settings.closed = true
	s.settings.mu.Unlock()
	if s.SyncRunner != nil {
		s.SyncRunner.StopPeriodic()
	}
	if s.httpSrv != nil {
		return s.httpSrv.Close()
	}
	return nil
}

func (s *Server) authMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		cw := &statusCaptureWriter{ResponseWriter: w, status: http.StatusOK}
		cw.Header().Set("Content-Type", "application/json; charset=utf-8")
		defer func() {
			if r.URL.Path == "/v1/diagnostics/logs" {
				return
			}
			lvl := "INFO"
			if cw.status >= 500 {
				lvl = "ERROR"
			} else if cw.status >= 400 {
				lvl = "WARN"
			}
			s.logDiag(lvl, "HTTP", r.Method+" "+r.URL.Path+" status="+strconv.Itoa(cw.status)+" ms="+strconv.FormatInt(time.Since(start).Milliseconds(), 10))
		}()
		if r.URL.Path == "/v1/health" || r.URL.Path == "/favicon.ico" || r.URL.Path == "/v1/app-ui" || r.URL.Path == "/v1/app/fs/thumb" || r.URL.Path == "/v1/app/fs/stream" || r.URL.Path == "/v1/app/nas/files/stream" || r.URL.Path == "/v1/app/nas/photos/thumb" || r.URL.Path == "/v1/book-ui" || r.URL.Path == "/v1/books-ui" || r.URL.Path == "/v1/books/cover" || r.URL.Path == "/v1/cinema-ui" || r.URL.Path == "/v1/cinema/img" || r.URL.Path == "/v1/cinema/openlist-img" || r.URL.Path == "/v1/photos-ui" || r.URL.Path == "/v1/photos/thumb" || r.URL.Path == "/v1/photos/full" || r.URL.Path == "/v1/music-ui" || r.URL.Path == "/v1/music/cover" {
			next.ServeHTTP(cw, r)
			return
		}
		if s.Token != "" {
			got := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
			if got != s.Token && !s.authorizedApp(r.URL.Path, got) && !s.authorizedBooks(r.URL.Path, got) && !s.authorizedCinema(r.URL.Path, got) && !s.authorizedPhotos(r.URL.Path, got) && !s.authorizedMusic(r.URL.Path, got) {
				cw.WriteHeader(http.StatusUnauthorized)
				_ = json.NewEncoder(cw).Encode(map[string]string{"error": "unauthorized"})
				return
			}
		}
		next.ServeHTTP(cw, r)
	})
}

func parsePageParams(r *http.Request) (cursor string, limit int) {
	q := r.URL.Query()
	cursor = q.Get("cursor")
	if cursor == "" {
		cursor = q.Get("after_path")
	}
	limit, _ = strconv.Atoi(q.Get("limit"))
	if limit <= 0 {
		limit = 200
	}
	return cursor, limit
}

func (s *Server) registerRoutes() {
	s.registerAppHub()
	s.registerAppNas()
	s.registerBooks()
	s.registerBooksHub()
	s.registerPhotos()
	s.registerPhotosHub()
	s.registerMusicHub()
	s.registerRenamer()
	s.registerNeoPlayer()
	s.registerCinemaHub()
	s.registerConfigBundle()
	s.mux.HandleFunc("/favicon.ico", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	})
	s.mux.HandleFunc("/v1/health", func(w http.ResponseWriter, r *http.Request) {
		ver, _ := s.Store.SchemaVersion()
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":         "ok",
			"engine":         "openlistdrive-glass-engine-go",
			"version":        "1.1.0",
			"schema_version": ver,
		})
	})

	s.mux.HandleFunc("/v1/diagnostics/logs", func(w http.ResponseWriter, r *http.Request) {
		limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
		lines := s.recentDiagLogs(limit)
		_ = json.NewEncoder(w).Encode(map[string]any{"count": len(lines), "lines": lines})
	})

	s.mux.HandleFunc("/v1/import/legacy", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			LegacyDBPath string `json:"legacy_db_path"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		n, err := s.Store.ImportFromLegacyDatabaseReadOnly(r.Context(), req.LegacyDBPath)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "imported": n})
	})

	s.mux.HandleFunc("/v1/index/upsert", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Files []db.IndexedFile `json:"files"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if err := s.Store.UpsertIndexedFiles(r.Context(), req.Files); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true, "upserted": len(req.Files)})
	})

	// Full keyset-cursor paginated endpoints — ZERO silent truncation!
	s.mux.HandleFunc("/v1/index/query", func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		cursor, limit := parsePageParams(r)
		var exts []string
		if raw := strings.TrimSpace(q.Get("exts")); raw != "" {
			exts = strings.Split(raw, ",")
		}
		page, err := s.Store.QueryIndexedPaged(r.Context(), q.Get("site_id"), q.Get("prefix"), exts, cursor, limit)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(page)
	})

	s.mux.HandleFunc("/v1/cinema/items", func(w http.ResponseWriter, r *http.Request) {
		siteID := r.URL.Query().Get("site_id")
		prefix := r.URL.Query().Get("prefix")
		cursor, limit := parsePageParams(r)
		videoExts := []string{"mp4", "mkv", "mov", "avi", "m4v", "webm", "ts", "m2ts", "flv", "wmv"}
		page, err := s.Store.QueryIndexedPaged(r.Context(), siteID, prefix, videoExts, cursor, limit)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		enrichments, _ := s.Store.ListEnrichments(r.Context(), siteID)
		progress, _ := s.Store.ListRecentProgress(r.Context(), siteID, "video", 500)
		scopes, _ := s.Store.ListScopes(r.Context(), siteID, "")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"files":       page.Items,
			"total_count": page.TotalCount,
			"has_more":    page.HasMore,
			"next_cursor": page.NextCursor,
			"enrichments": enrichments,
			"progress":    progress,
			"scopes":      scopes,
		})
	})

	s.mux.HandleFunc("/v1/cinema/candidates", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Kind   string         `json:"kind"`
			Query  string         `json:"query"`
			Year   *int           `json:"year,omitempty"`
			Config scraper.Config `json:"config"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		effCfg := s.effectiveScraperConfig(r.Context(), req.Config.TmdbAPIKey, req.Config.TmdbAPIBase, req.Config.TmdbImageBase, req.Config.BangumiBase)
		cands := scraper.New(effCfg).SearchCandidates(r.Context(), req.Kind, req.Query, req.Year)
		_ = json.NewEncoder(w).Encode(map[string]any{"candidates": cands})
	})

	// Single-file exact match (NEVER modifies sibling files!)
	s.mux.HandleFunc("/v1/cinema/fix-match", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SiteID      string                  `json:"site_id"`
			RemotePath  string                  `json:"remote_path"`
			Kind        string                  `json:"kind"`
			CustomTitle string                  `json:"custom_title,omitempty"`
			Year        *int                    `json:"year,omitempty"`
			TmdbID      *int                    `json:"tmdb_id,omitempty"`
			BangumiID   *int                    `json:"bangumi_id,omitempty"`
			Candidate   *scraper.MatchCandidate `json:"candidate,omitempty"`
			Config      scraper.Config          `json:"config"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		effCfg := s.effectiveScraperConfig(r.Context(), req.Config.TmdbAPIKey, req.Config.TmdbAPIBase, req.Config.TmdbImageBase, req.Config.BangumiBase)
		var enr *db.MediaEnrichment
		if req.Candidate != nil {
			enr = scraper.CandidateToEnrichment(req.SiteID, req.RemotePath, *req.Candidate, nil, nil, true)
		} else if (req.TmdbID != nil && *req.TmdbID > 0) || (req.BangumiID != nil && *req.BangumiID > 0) {
			enr = scraper.New(effCfg).FetchByExplicitID(r.Context(), req.SiteID, req.RemotePath, req.Kind, req.TmdbID, req.BangumiID)
		} else if strings.TrimSpace(req.CustomTitle) != "" {
			cands := scraper.New(effCfg).SearchCandidates(r.Context(), req.Kind, req.CustomTitle, req.Year)
			if len(cands) > 0 {
				enr = scraper.CandidateToEnrichment(req.SiteID, req.RemotePath, cands[0], nil, nil, true)
			} else {
				enr = &db.MediaEnrichment{
					SiteID: req.SiteID, RemotePath: req.RemotePath, Kind: req.Kind,
					Title: strings.TrimSpace(req.CustomTitle), Year: req.Year,
					CastJSON: "[]", Source: "manual", ManualLocked: true,
				}
			}
		}
		if enr == nil {
			http.Error(w, "no matching metadata found", http.StatusNotFound)
			return
		}
		if err := s.Store.UpsertEnrichment(r.Context(), *enr); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		raw, _ := json.Marshal(enr)
		_, _ = s.Store.AppendSyncOutbox(r.Context(), db.SyncOutboxRow{
			EntityType: "enrichment", EntityKey: enr.SiteID + "|" + enr.RemotePath,
			Payload: string(raw), DeviceID: s.syncConfig().DeviceID,
		})
		_ = json.NewEncoder(w).Encode(map[string]any{
			"enrichment": enr,
			"nfo_xml":    scraper.BuildKodiNFO(*enr),
		})
	})

	s.mux.HandleFunc("/v1/cinema/scrape", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			SiteID      string         `json:"site_id"`
			RemotePath  string         `json:"remote_path"`
			FileName    string         `json:"file_name"`
			Kind        string         `json:"kind"`
			ExistingNfo string         `json:"existing_nfo,omitempty"`
			Config      scraper.Config `json:"config"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		effCfg := s.effectiveScraperConfig(r.Context(), req.Config.TmdbAPIKey, req.Config.TmdbAPIBase, req.Config.TmdbImageBase, req.Config.BangumiBase)
		enr := scraper.New(effCfg).ScrapeOne(r.Context(), req.SiteID, req.RemotePath, req.FileName, req.Kind, req.ExistingNfo)
		if err := s.Store.UpsertEnrichment(r.Context(), *enr); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"enrichment": enr,
			"nfo_xml":    scraper.BuildKodiNFO(*enr),
		})
	})

	s.mux.HandleFunc("/v1/music/items", func(w http.ResponseWriter, r *http.Request) {
		siteID := r.URL.Query().Get("site_id")
		prefix := r.URL.Query().Get("prefix")
		cursor, limit := parsePageParams(r)
		audioExts := []string{"mp3", "flac", "wav", "aac", "m4a", "ogg", "opus", "wma", "aiff", "alac"}
		page, err := s.Store.QueryIndexedPaged(r.Context(), siteID, prefix, audioExts, cursor, limit)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		tags, _ := s.Store.ListAssetTags(r.Context(), siteID, "music")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"files":       page.Items,
			"total_count": page.TotalCount,
			"has_more":    page.HasMore,
			"next_cursor": page.NextCursor,
			"tags":        tags,
		})
	})

	s.mux.HandleFunc("/v1/music/tags", func(w http.ResponseWriter, r *http.Request) {
		var tag db.AssetTag
		if err := json.NewDecoder(r.Body).Decode(&tag); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if tag.Kind == "" {
			tag.Kind = "music"
		}
		if err := s.Store.UpsertAssetTag(r.Context(), tag); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
	})

	s.mux.HandleFunc("/v1/music/lyrics", func(w http.ResponseWriter, r *http.Request) {
		artist := r.URL.Query().Get("artist")
		title := r.URL.Query().Get("title")
		if title == "" {
			artist, title = lyrics.GuessArtistAndTitle(r.URL.Query().Get("filename"))
		}
		enableChinese := r.URL.Query().Get("netease") != "0"
		res := s.Lyrics.FetchOnline(r.Context(), artist, title, enableChinese)
		_ = json.NewEncoder(w).Encode(res)
	})

	s.mux.HandleFunc("/v1/books/items", func(w http.ResponseWriter, r *http.Request) {
		siteID := r.URL.Query().Get("site_id")
		prefix := r.URL.Query().Get("prefix")
		cursor, limit := parsePageParams(r)
		bookExts := []string{"epub", "mobi", "azw3", "azw", "kf8", "fb2", "pdf", "txt", "md", "markdown", "cbz", "cbr"}
		page, err := s.Store.QueryIndexedPaged(r.Context(), siteID, prefix, bookExts, cursor, limit)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		progress, _ := s.Store.ListRecentProgress(r.Context(), siteID, "book", 500)
		_ = json.NewEncoder(w).Encode(map[string]any{
			"files":       page.Items,
			"total_count": page.TotalCount,
			"has_more":    page.HasMore,
			"next_cursor": page.NextCursor,
			"progress":    progress,
		})
	})

	s.mux.HandleFunc("/v1/scopes", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			list, err := s.Store.ListScopes(r.Context(), r.URL.Query().Get("site_id"), r.URL.Query().Get("kind"))
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"scopes": list})
		case http.MethodPost:
			var sc db.LibraryScope
			if err := json.NewDecoder(r.Body).Decode(&sc); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.Store.UpsertScope(r.Context(), sc); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			raw, _ := json.Marshal(sc)
			_, _ = s.Store.AppendSyncOutbox(r.Context(), db.SyncOutboxRow{
				EntityType: "scope", EntityKey: sc.ScopeID, Payload: string(raw), DeviceID: s.syncConfig().DeviceID,
			})
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		case http.MethodDelete:
			id := r.URL.Query().Get("scope_id")
			if err := s.Store.DeleteScope(r.Context(), id); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			raw, _ := json.Marshal(db.LibraryScope{ScopeID: id})
			_, _ = s.Store.AppendSyncOutbox(r.Context(), db.SyncOutboxRow{
				EntityType: "scope", EntityKey: id, Payload: string(raw), Deleted: true, DeviceID: s.syncConfig().DeviceID,
			})
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		}
	})

	s.mux.HandleFunc("/v1/progress", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			p, err := s.Store.GetProgress(r.Context(), r.URL.Query().Get("site_id"), r.URL.Query().Get("remote_path"))
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"progress": p})
		case http.MethodPost:
			var p db.PlaybackProgress
			if err := json.NewDecoder(r.Body).Decode(&p); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if p.DeviceID == "" {
				p.DeviceID = s.syncConfig().DeviceID
			}
			if err := s.Store.UpsertProgress(r.Context(), p); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			raw, _ := json.Marshal(p)
			_, _ = s.Store.AppendSyncOutbox(r.Context(), db.SyncOutboxRow{
				EntityType: "progress", EntityKey: p.SiteID + "|" + p.RemotePath, Payload: string(raw), DeviceID: p.DeviceID,
			})
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		}
	})

	s.mux.HandleFunc("/v1/books/highlights", func(w http.ResponseWriter, r *http.Request) {
		switch r.Method {
		case http.MethodGet:
			list, err := s.Store.ListHighlights(r.Context(), r.URL.Query().Get("site_id"), r.URL.Query().Get("remote_path"))
			if err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"highlights": list})
		case http.MethodPost:
			var h db.BookHighlight
			if err := json.NewDecoder(r.Body).Decode(&h); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.Store.UpsertHighlight(r.Context(), h); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			raw, _ := json.Marshal(h)
			_, _ = s.Store.AppendSyncOutbox(r.Context(), db.SyncOutboxRow{
				EntityType: "highlight", EntityKey: h.ID, Payload: string(raw), DeviceID: s.syncConfig().DeviceID,
			})
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		case http.MethodDelete:
			id := r.URL.Query().Get("id")
			if err := s.Store.DeleteHighlight(r.Context(), id); err != nil {
				http.Error(w, err.Error(), http.StatusInternalServerError)
				return
			}
			raw, _ := json.Marshal(db.BookHighlight{ID: id, Deleted: true})
			_, _ = s.Store.AppendSyncOutbox(r.Context(), db.SyncOutboxRow{
				EntityType: "highlight", EntityKey: id, Payload: string(raw), Deleted: true, DeviceID: s.syncConfig().DeviceID,
			})
			_ = json.NewEncoder(w).Encode(map[string]any{"ok": true})
		}
	})

	// Serverless `.glass/` cross-device incremental sync endpoints
	s.mux.HandleFunc("/v1/sync/config", func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPost || r.Method == http.MethodPut {
			cfg := s.syncConfig()
			if err := json.NewDecoder(r.Body).Decode(&cfg); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			if err := s.configureSync(r.Context(), cfg); err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"config":   s.syncConfig(),
			"manifest": syncmeta.BuildManifest(),
		})
	})

	s.mux.HandleFunc("/v1/sync/export-delta", func(w http.ResponseWriter, r *http.Request) {
		afterSeq, _ := strconv.ParseInt(r.URL.Query().Get("after_seq"), 10, 64)
		jsonl, endSeq, count, err := syncmeta.ExportDeltaJSONL(r.Context(), s.Store, s.syncConfig(), afterSeq, 1000)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"cloud_path": syncmeta.DeltaCloudPath(s.syncConfig().CloudRoot, s.syncConfig().DeviceID, endSeq),
			"end_seq":    endSeq,
			"count":      count,
			"jsonl":      string(jsonl),
		})
	})

	s.mux.HandleFunc("/v1/sync/apply-delta", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			PeerDeviceID string `json:"peer_device_id"`
			JSONL        string `json:"jsonl"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		rep, err := syncmeta.ApplyPeerDeltaJSONL(r.Context(), s.Store, s.syncConfig(), req.PeerDeviceID, []byte(req.JSONL))
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(rep)
	})

	s.mux.HandleFunc("/v1/sync/run", func(w http.ResponseWriter, r *http.Request) {
		var req syncmeta.CloudSyncRequest
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if req.Config.DeviceID == "" {
			req.Config = s.syncConfig()
		}
		if strings.TrimSpace(req.OpenListBaseURL) == "" {
			target, ok := s.syncTarget(req.SiteID)
			if !ok {
				http.Error(w, "sync site unavailable", http.StatusConflict)
				return
			}
			req.OpenListBaseURL, req.OpenListToken = target.OpenListBaseURL, target.OpenListToken
		}
		sum, err := s.SyncRunner.RunOnce(r.Context(), s.Store, req)
		if err != nil {
			http.Error(w, err.Error(), http.StatusBadGateway)
			return
		}
		_ = json.NewEncoder(w).Encode(sum)
	})

	s.mux.HandleFunc("/v1/sync/schedule", func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Enable          bool                      `json:"enable"`
			IntervalSeconds int                       `json:"interval_seconds"`
			SyncRequest     syncmeta.CloudSyncRequest `json:"sync_request"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		cfg := s.syncConfig()
		cfg.Enabled = req.Enable
		if req.Enable {
			target, ok := s.syncTarget(req.SyncRequest.SiteID)
			if !ok || (req.SyncRequest.OpenListBaseURL != "" && strings.TrimRight(req.SyncRequest.OpenListBaseURL, "/") != target.OpenListBaseURL) {
				http.Error(w, "connect the requested site before enabling sync", http.StatusConflict)
				return
			}
			cfg.SiteID = target.SiteID
			cfg.IntervalSeconds = req.IntervalSeconds
			if req.SyncRequest.Config.CloudRoot != "" { cfg.CloudRoot = req.SyncRequest.Config.CloudRoot }
		}
		if err := s.configureSync(r.Context(), cfg); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"running": req.Enable, "interval_seconds": s.syncConfig().IntervalSeconds})
	})

	s.mux.HandleFunc("/v1/sync/status", func(w http.ResponseWriter, r *http.Request) {
		last, lastErr, running := s.SyncRunner.Status()
		_ = json.NewEncoder(w).Encode(map[string]any{
			"running":    running,
			"last_sync":  last,
			"last_error": lastErr,
			"config":     s.syncConfig(),
		})
	})
}
